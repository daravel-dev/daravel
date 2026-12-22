@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// A server of one isolate told to stop ends its process, whatever the
/// application left behind: a timer alone keeps an isolate, and with it the
/// process, running, while nothing listens any more
/// (fixtures/held_server.dart).
void main() {
  late Directory directory;
  late String program;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_held_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'held_server.dart'),
      directory,
    );
  });
  tearDownAll(() => deleteTempDirectory(directory));

  /// Starts the server, sends [requests], stops it with SIGTERM, and returns its exit code and output.
  Future<(int, String)> stopped(List<String> requests) async {
    final port = await freePort();
    final server = await Process.start(Platform.resolvedExecutable, [
      program,
      '$port',
    ]);
    final output = StringBuffer();
    final read = Future.wait([
      for (final stream in [server.stdout, server.stderr])
        stream.transform(utf8.decoder).forEach(output.write),
    ]);
    var ended = false;
    unawaited(server.exitCode.then((_) => ended = true));
    addTearDown(() async {
      if (!ended) {
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
      }
    });
    final waited = Stopwatch()..start();
    while (!'$output'.contains('listening on')) {
      if (ended || waited.elapsed > const Duration(seconds: 60)) {
        fail('it did not start:\n$output');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final client = HttpClient();
    for (final path in requests) {
      final request = await client.get('127.0.0.1', port, path);
      await (await request.close()).drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    client.close(force: true);
    server.kill(ProcessSignal.sigterm);
    final code = await server.exitCode.timeout(
      const Duration(seconds: 15),
      onTimeout: () => fail('the process still runs:\n$output'),
    );
    await read;
    return (code, '$output');
  }

  // What the server says before it ends a process that something still holds.
  const held = 'The server has stopped';

  test('a refresh of Cache.flexible that never ends', () async {
    final (code, output) = await stopped(['/flexible', '/flexible']);
    expect(code, 0);
    expect(output, contains('served'));
    expect(output, isNot(contains(held)), reason: 'its timer was cancelled');
  });

  test('a computation of Cache.remember that never ends', () async {
    final (code, output) = await stopped(['/remember']);
    expect(code, 0);
    expect(output, isNot(contains(held)), reason: 'its timer was cancelled');
  });

  test('nothing is logged when nothing is left', () async {
    final (code, output) = await stopped([]);
    expect(code, 0);
    expect(output, isNot(contains(held)));
  });
}
