@TestOn('!windows')
// A start alone may take a minute on a busy machine.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/compiled_program.dart';
import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// A server told to stop ends its process, whatever the
/// application left behind: a timer alone keeps an isolate, and with it the
/// process, running, while nothing listens any more
/// (fixtures/held_server.dart).
void main() =>
    stopHeld(p.join('test', 'server', 'fixtures', 'held_server.dart'));

/// The tests, of the server [script] runs with [environment] added;
/// [banner] is in the line it logs when it listens. For the engine
/// `package:daravel_native` runs them on (#762), which [build]s its program
/// with its library.
void stopHeld(
  String script, {
  Map<String, String> environment = const {},
  String? banner,
  BuildProgram build = kernelProgram,
}) {
  late Directory directory;
  late List<String> program;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_held_');
    program = await build(script, directory);
  });
  tearDownAll(() => deleteTempDirectory(directory));

  sideBySide(
    'a server that something holds',
    atOnce: 4,
    limit: const Duration(minutes: 3),
    (cases) => _held(cases, () => program, environment, banner),
  );
}

void _held(
  Cases cases,
  List<String> Function() program,
  Map<String, String> environment,
  String? banner,
) {
  final Cases(:test) = cases;

  /// Starts the server, sends [requests], stops it with SIGTERM (unless
  /// [signal] is false), and returns its exit code and output.
  Future<(int, String)> stopped(
    List<String> requests, {
    List<String> modes = const [],
    bool signal = true,
  }) async {
    final port = await freePort();
    final [executable, ...before] = program();
    final server = await Process.start(executable, [
      ...before,
      '$port',
      ...modes,
    ], environment: environment);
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
    // The first worker listens before the supervisor's hook has run.
    final started = modes.contains('supervised')
        ? 'timer left in the main isolate'
        : modes.contains('processes')
        ? 'processes listening'
        : 'listening on';
    // The line with the banner may come later: with several processes another
    // one logs it, and a line can arrive in two parts.
    while (!'$output'.contains(started) || !'$output'.contains(banner ?? '')) {
      if (ended || waited.elapsed > const Duration(minutes: 2)) {
        fail('it did not start:\n$output');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final client = HttpClient();
    for (final path in requests) {
      final request = await client.open(
        path == '/idempotent' ? 'POST' : 'GET',
        '127.0.0.1',
        port,
        path,
      );
      request.headers.set('idempotency-key', 'key-1');
      await (await request.close()).drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    client.close(force: true);
    if (signal) {
      server.kill(ProcessSignal.sigterm);
    }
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

  test('an idempotent request whose handler never ends', () async {
    final (code, output) = await stopped(['/idempotent']);
    expect(code, 0);
    expect(output, isNot(contains(held)), reason: 'its timer was cancelled');
  });

  test(
    'a timer the application left: ended after the limit, and logged',
    () async {
      final (code, output) = await stopped(['/timer']);
      expect(code, 0);
      expect(output, contains('served'));
      expect(output, contains('$held, but 3 s later its process still runs'));
    },
  );

  test(
    'what the log says then is written by a handler that uses a facade',
    () async {
      final (code, output) = await stopped(['/timer'], modes: ['log']);
      expect(code, 0);
      final kept = output.split('\n').where((l) => l.startsWith('kept for'));
      expect(
        kept.last,
        'kept for Held: $held, but 3 s later its process still '
        'runs: something of the application (a timer, a listener, an open '
        'connection) keeps it. The process ends now.',
      );
    },
  );

  test('a withShutdown hook that never ends: the log names it', () async {
    final (code, output) = await stopped([], modes: ['hook']);
    expect(code, 0);
    expect(output, isNot(contains('served')));
    expect(
      output,
      contains('$held, but 3 s later it is still releasing a withShutdown'),
    );
  });

  test('a withShutdown hook that never returns', () async {
    final (code, _) = await stopped([], modes: ['stuck']);
    expect(code, 0);
  });

  test('a timer in the main isolate of a supervised server', () async {
    final (code, output) = await stopped([], modes: ['supervised']);
    expect(code, 0);
    expect(output, contains('served'));
    expect(output, contains(held));
  });

  test('a restart for the memory keeps its exit code', () async {
    final (code, output) = await stopped(
      ['/timer'],
      modes: ['memory'],
      signal: false,
    );
    expect(code, 12);
    expect(output, contains(held));
  });

  test('that exit code is kept when a hook never returns, too', () async {
    final (code, output) = await stopped(
      ['/timer'],
      modes: ['memory', 'stuck'],
      signal: false,
    );
    expect(code, 12);
    expect(output, contains('$held, but code that does not return'));
  });

  test('a timer in the process that started the others', () async {
    final (code, output) = await stopped([], modes: ['processes']);
    expect(code, 0);
    expect(output, contains('served'));
    expect(output, contains('$held, but 3 s later its process still runs'));
  });

  test('nothing is logged when nothing is left', () async {
    final (code, output) = await stopped([]);
    expect(code, 0);
    expect(output, isNot(contains(held)));
  });
}
