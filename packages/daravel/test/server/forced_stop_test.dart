import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/compiled_program.dart';
import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// The exit code of a server whose stop cut requests or jobs off at the end of
/// SHUTDOWN_TIMEOUT (#846): 13 with SHUTDOWN_REPORT_FORCED=true, 0 without, as
/// ever (fixtures/forced_stop_server.dart).
void main() {
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_forced_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'forced_stop_server.dart'),
      directory,
    );
  });
  tearDownAll(() => deleteTempDirectory(directory));

  sideBySide('a server that is stopped', atOnce: 4, stops);
}

/// The server's program, compiled once for all the cases, and where.
late final String program;
late final Directory directory;

void stops(Cases cases) {
  final Cases(:test, :group) = cases;

  /// Runs the server with [settings], asks for [requests] and stops it: with
  /// so many SIGTERM, or by itself when there are none, and [alsoChild] of a
  /// launcher with two more. Its exit code; [answer] gets that of the last
  /// request.
  Future<int> stopped(
    Map<String, String> settings, {
    List<String> requests = const [],
    int signals = 0,
    bool alsoChild = false,
    Completer<String>? answer,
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

    // Both, in any order: an embedded worker starts before the port listens.
    await says('listening on');
    await says(ready);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final path in requests) {
      final request = await client.get('127.0.0.1', port, path);
      final answered = request.close().then(
        (response) => response.transform(utf8.decoder).join(),
      );
      if (path == '/timer') {
        await answered;
        continue;
      }
      answered.then((body) => answer?.complete(body)).ignore();
      await says('request started');
    }
    final child = switch (RegExp(r'Process 0 \(pid (\d+)\)')
        .firstMatch('$output')) {
      final match? when alsoChild => int.parse(match[1]!),
      _ => null,
    };
    if (signals == 0) {
      final request = await client.get('127.0.0.1', port, '/stop');
      (await request.close()).drain<void>().ignore();
    }
    for (var i = 0; i < signals; i++) {
      server.kill(ProcessSignal.sigterm);
      if (child != null) {
        Process.killPid(child);
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (child != null) {
        Process.killPid(child);
      }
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

  // Windows has no SIGTERM.
  group('SIGTERM', skip: Platform.isWindows ? 'no SIGTERM' : null, () {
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

    // systemd signals every process of a unit without KillMode=mixed, and the
    // launcher its child: two for that one, however they fall.
    for (final settings in const [
      {'SERVER_SWAP': 'true'},
      {'SERVER_SWAP': 'true', 'APP_ISOLATES': '2'},
    ]) {
      test('a second one does not end the child of a launcher, which finishes '
          'its request: 0 with $settings', () async {
        final answer = Completer<String>();
        expect(
          await stopped(
            {...report, ...settings},
            requests: ['/slow'],
            signals: 1,
            alsoChild: true,
            answer: answer,
            ready: 'process listening',
          ),
          0,
        );
        expect(await answer.future, 'whole');
      });
    }

    test('a child that something keeps running after its last request: 0, for '
        'nothing was cut', () async {
      expect(
        await stopped(
          {...report, 'SERVER_SWAP': 'true'},
          requests: ['/timer'],
          signals: 1,
          ready: 'process listening',
        ),
        0,
      );
    });

    test('a second one ends the server at once, as ever', () async {
      expect(
        await stopped(report, requests: ['/never'], signals: 2),
        -ProcessSignal.sigterm.signalNumber,
      );
    });
  });
}
