@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/compiled_program.dart';
import '../support/side_by_side.dart';
import '../support/temp_directory.dart';

/// The embedded workers are asked to stop when the server starts draining,
/// while its requests finish, so both share one SHUTDOWN_TIMEOUT; serveWith
/// returns once they have stopped (fixtures/embedded_stop_server.dart).
void main() {
  final built = Directory.systemTemp.createTempSync('daravel_stop_built_');
  setUpAll(() async {
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'embedded_stop_server.dart'),
      built,
    );
  });
  tearDownAll(() => deleteTempDirectory(built));

  sideBySide('a server and its embedded worker', atOnce: 4, stops);

  test('serve() whose onStarted throws stops the listener it bound, and '
      'shuts the application down once', () async {
    final probe = await ServerSocket.bind('127.0.0.1', 0);
    final port = probe.port;
    await probe.close();
    final directory = await Directory.systemTemp.createTemp('daravel_started_');
    addTearDown(() => deleteTempDirectory(directory));
    var closed = 0;
    final app = Application.configure(basePath: directory.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withShutdown((_) async => closed++)
        .create();
    await expectLater(
      app.serve(
        options: ServeOptions(
          host: '127.0.0.1',
          port: port,
          handleSignals: false,
        ),
        onStarted: (_) => throw StateError('readiness not reported'),
      ),
      throwsA(isA<StateError>()),
    );
    expect(closed, 1);
    final again = await ServerSocket.bind('127.0.0.1', port);
    await again.close();
  });

  Future<(Application, int Function(), int)> served() async {
    final probe = await ServerSocket.bind('127.0.0.1', 0);
    final port = probe.port;
    await probe.close();
    final directory = await Directory.systemTemp.createTemp('daravel_serve_');
    addTearDown(() => deleteTempDirectory(directory));
    var closed = 0;
    final app = Application.configure(basePath: directory.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withShutdown((_) async => closed++)
        .create();
    return (app, () => closed, port);
  }

  test('onStarted is not called for a server stopped before it '
      'listened', () async {
    final (app, closed, port) = await served();
    await app.boot();
    var started = false;
    final serving = app.serve(
      options: ServeOptions(
        host: '127.0.0.1',
        port: port,
        handleSignals: false,
      ),
      onStarted: (_) => started = true,
    );
    for (var i = 0; i < 1000 && app.engine == null; i++) {
      await Future<void>.value();
    }
    expect(app.engine, isNotNull);
    await app.shutdown();
    await serving.timeout(const Duration(seconds: 10));
    expect(started, isFalse);
    expect(closed(), 1);
  });

  test('serve() that cannot bind its port shuts the application down once, '
      'and says why', () async {
    final taken = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(taken.close);
    final directory = await Directory.systemTemp.createTemp('daravel_bind_');
    addTearDown(() => deleteTempDirectory(directory));
    var closed = 0;
    final app = Application.configure(basePath: directory.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withShutdown((_) async => closed++)
        .create();
    await expectLater(
      app.serve(
        options: ServeOptions(host: '127.0.0.1', port: taken.port),
      ),
      throwsA(isA<SocketException>()),
    );
    expect(closed, 1);
  });
}

/// The server's program, compiled once for all the cases.
late final String program;

void stops(Cases cases) {
  final Cases(:test) = cases;

  /// Starts the fixture with [isolates], sends `GET /slow`, calls [stop]
  /// once the request runs, and checks how the process ended; [returns]
  /// when serveWith returns (a child whose parent is gone exits instead).
  Future<void> stopsTogether(
    void Function(Process process) stop, {
    int isolates = 1,
    Map<String, String> environment = const {},
    bool returns = true,
    bool drainFirst = false,
  }) async {
    final directory = await Directory.systemTemp.createTemp('daravel_stop_');
    addTearDown(() => deleteTempDirectory(directory));
    final process = await Process.start(
      Platform.resolvedExecutable,
      [program, '$isolates'],
      environment: {
        'SERVED_DIRECTORY': directory.path,
        'SERVED_ISOLATES': '$isolates',
        ...environment,
      },
    );
    final output = <String>[];
    final lines = StreamController<String>.broadcast();
    final read = [
      for (final stream in [process.stdout, process.stderr])
        stream.transform(utf8.decoder).transform(const LineSplitter()).listen((
          line,
        ) {
          output.add(line);
          lines.add(line);
        }).asFuture<void>(),
    ];
    var exited = false;
    addTearDown(() async {
      if (!exited) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      await lines.close();
    });
    Future<String> seen(String text) async {
      for (final line in output) {
        if (line.contains(text)) {
          return line;
        }
      }
      return lines.stream
          .firstWhere((line) => line.contains(text))
          .timeout(
            const Duration(seconds: 240),
            onTimeout: () => fail('no "$text":\n${output.join('\n')}'),
          );
    }

    final listening = await seen('listening on http://127.0.0.1:');
    final port = int.parse(
      RegExp(r'127\.0\.0\.1:(\d+)').firstMatch(listening)!.group(1)!,
    );
    // Every HTTP isolate is ready, and the worker runs.
    while (output.where((line) => line.contains('listening on')).length <
        isolates) {
      await lines.stream.first.timeout(
        const Duration(seconds: 240),
        onTimeout: () => fail('not ready:\n${output.join('\n')}'),
      );
    }
    await seen('worker started');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<String> get(String path) async {
      final request = await client.get('127.0.0.1', port, path);
      final response = await request.close();
      return response.transform(utf8.decoder).join();
    }

    if (drainFirst) {
      // A drain marked on its own does not stop the worker.
      expect(await get('/drain'), 'ok');
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(output, isNot(contains('worker stopping')));
    }
    final answer = get('/slow');
    await seen('request started');
    stop(process);
    expect(await answer, 'ok');
    final code = await process.exitCode.timeout(
      const Duration(seconds: 60),
      onTimeout: () => fail('still running:\n${output.join('\n')}'),
    );
    exited = true;
    await Future.wait(read);
    final log = output.join('\n');
    int at(String text) => output.indexWhere((line) => line.contains(text));
    expect(code, 0, reason: log);
    expect(at('worker stopping'), isNot(-1), reason: log);
    expect(
      at('worker stopping'),
      lessThan(at('request done')),
      reason: 'the worker was asked to stop only after the request:\n$log',
    );
    // The coordinator stays open for the worker after HTTP has stopped.
    expect(log, contains('worker cache kept'));
    expect(at('worker done'), isNot(-1), reason: log);
    if (returns) {
      expect(at('worker done'), lessThan(at('served')), reason: log);
      // The main isolate's application is shut down once.
      expect(
        output.where((line) => line == 'closed main'),
        hasLength(1),
        reason: log,
      );
    }
    expect(log, isNot(contains('did not stop in time')));
  }

  test(
    'SIGTERM asks the embedded worker to stop while a request is still '
    'running',
    timeout: const Timeout(Duration(minutes: 6)),
    () => stopsTogether((process) => process.kill(ProcessSignal.sigterm)),
  );

  test(
    'under a supervisor too, and the worker still has the coordinator once '
    'the HTTP isolates are gone',
    timeout: const Timeout(Duration(minutes: 6)),
    () => stopsTogether(
      (process) => process.kill(ProcessSignal.sigterm),
      isolates: 2,
    ),
  );

  test(
    'a drain marked on its own leaves the worker running until the stop',
    timeout: const Timeout(Duration(minutes: 6)),
    () => stopsTogether(
      (process) => process.kill(ProcessSignal.sigterm),
      drainFirst: true,
    ),
  );

  test(
    'a child whose parent is gone stops its embedded worker the same way',
    timeout: const Timeout(Duration(minutes: 6)),
    () => stopsTogether(
      (process) => unawaited(process.stdin.close()),
      environment: const {'DARAVEL_PROCESS_WATCH_PARENT': 'stdin'},
      returns: false,
    ),
  );
}
