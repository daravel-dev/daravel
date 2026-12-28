import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// The exit code of a server whose stop cut requests or jobs off at the end of
/// SHUTDOWN_TIMEOUT (#846): 13 with SHUTDOWN_REPORT_FORCED=true, 0 without, as
/// ever (fixtures/forced_stop_server.dart).
void main() {
  late Directory directory;
  late String program;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_forced_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'forced_stop_server.dart'),
      directory,
    );
  });
  tearDownAll(() => deleteTempDirectory(directory));

  /// Runs the server with [settings], asks for [requests] and stops it: with
  /// so many SIGTERM, or by itself when there are none. Its exit code.
  Future<int> stopped(
    Map<String, String> settings, {
    List<String> requests = const [],
    int signals = 0,
    String ready = 'listening on',
  }) async {
    final port = await freePort();
    final server = await Process.start(
      Platform.resolvedExecutable,
      [program],
      environment: {
        'SERVED_DIRECTORY': directory.path,
        'APP_PORT': '$port',
        'APP_ISOLATES': '1',
        ...settings,
      },
    );
    final output = StringBuffer();
    for (final stream in [server.stdout, server.stderr]) {
      stream.transform(utf8.decoder).listen(output.write);
    }
    int? code;
    unawaited(server.exitCode.then((value) => code = value));
    addTearDown(() async {
      if (code == null) {
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
      }
    });
    Future<void> says(String text) async {
      final waited = Stopwatch()..start();
      while (!'$output'.contains(text)) {
        if (code != null || waited.elapsed > const Duration(minutes: 1)) {
          fail('no "$text", exit code $code:\n$output');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    await says(ready);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final path in requests) {
      final request = await client.get('127.0.0.1', port, path);
      request.close().ignore();
      await says('request started');
    }
    if (signals == 0) {
      final request = await client.get('127.0.0.1', port, '/stop');
      (await request.close()).drain<void>().ignore();
    }
    for (var i = 0; i < signals; i++) {
      server.kill(ProcessSignal.sigterm);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return server.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () => fail('the process still runs:\n$output'),
    );
  }

  const report = {'SHUTDOWN_REPORT_FORCED': 'true'};
  const busy = {'SERVER_EMBED_WORKERS': 'busy'};

  test('a request that was cut: 13, and 0 when nobody asked for it', () async {
    expect(await stopped(report, requests: ['/never']), 13);
    expect(await stopped(const {}, requests: ['/never']), 0);
  });

  test('an embedded worker that had to be killed: 13, and 0 when nobody asked '
      'for it', () async {
    expect(await stopped({...report, ...busy}, ready: 'busy started'), 13);
    expect(await stopped(busy, ready: 'busy started'), 0);
  });

  test('a scheduled task that was given up: 13', () async {
    const scheduler = {'SERVER_EMBED_SCHEDULER': 'true'};
    expect(await stopped({...report, ...scheduler}, ready: 'task started'), 13);
  });

  test('a clean stop: 0', () async {
    expect(await stopped(report), 0);
  });

  group('SIGTERM', testOn: '!windows', () {
    for (final (what, settings, ready) in [
      ('one isolate', const {'APP_ISOLATES': '1'}, 'listening on'),
      ('two isolates', const {'APP_ISOLATES': '2'}, 'workers listening'),
      ('two processes', const {'APP_PROCESSES': '2'}, 'processes listening'),
      ('one that can swap', const {'SERVER_SWAP': 'true'}, 'process listening'),
    ]) {
      test('$what: 13 when a request was cut, else 0', () async {
        final all = {...report, ...settings};
        expect(
          await stopped(all, requests: ['/never'], signals: 1, ready: ready),
          13,
        );
        expect(await stopped(all, signals: 1, ready: ready), 0);
      });
    }

    test('a second one ends the server at once, as ever', () async {
      expect(
        await stopped(report, requests: ['/never'], signals: 2),
        -ProcessSignal.sigterm.signalNumber,
      );
    });
  });
}
