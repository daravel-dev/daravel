// Whether the supervisor is stopping is its own.
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/foundation/server_sizing_boot_test.dart' as sizing;
import '../../daravel/test/server/support/free_port.dart';
import 'support/backend.dart';

/// Top-level factory: sendable to worker isolates.
Application _app() => Application.configure(basePath: Directory.systemTemp.path)
    .withNativeEngine()
    .withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'HTTP_NATIVE_BACKEND': testBackend,
    })
    .withLogLevel(LogLevel.critical)
    .withRouting(
      apiPrefix: '',
      api: (router) {
        router.get('/worker', (request) => '${Isolate.current.debugName}');
        // Ends the isolate as an error that ends it does: nothing closes
        // the server.
        router.get('/die', (request) async => Isolate.exit());
        router.get('/die/{name}', (request) async {
          final name = Isolate.current.debugName;
          return request.routeParams['name'] == name ? Isolate.exit() : name;
        });
      },
    )
    .create();

/// Its release ends no sooner than a query that nobody answers.
Application _heldApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_BACKEND': testBackend,
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/held', (_) => Completer<void>().future),
        )
        .withShutdown((_) => Completer<void>().future)
        .create();

/// The isolates of `APP_ISOLATES` on relic_native (#762): one native
/// server on the port, and what happens when one of them is lost; on the
/// core, a server for each.
void main() {
  final unavailable = backendUnavailable();
  if (unavailable != null) {
    test('native workers', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }

  late MemoryHandler log;

  Future<(Supervisor, int)> start({
    int maxCrashesPerMinute = 5,
    ApplicationFactory factory = _app,
    Duration shutdownTimeout = const Duration(seconds: 10),
  }) async {
    // A port of its own: with port 0 each isolate would bind another.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    log = MemoryHandler();
    final supervisor = Supervisor(
      factory,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        engine: 'native',
        drainGrace: const Duration(milliseconds: 50),
        shutdownTimeout: shutdownTimeout,
      ),
      logger: Logger(handlers: [log]),
      maxCrashesPerMinute: maxCrashesPerMinute,
    );
    addTearDown(supervisor.stop);
    await supervisor.start();
    return (supervisor, port);
  }

  /// The bodies of the answers to [count] requests for [path], on as many
  /// connections open at once: relic_native hands a new connection to the
  /// worker that has the fewest.
  Future<List<String>> get(int port, String path, {int count = 1}) async {
    final sockets = [
      for (var i = 0; i < count; i++) await Socket.connect('127.0.0.1', port),
    ];
    try {
      return await Future.wait([
        for (final socket in sockets)
          () async {
            socket.write(
              'GET $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
            );
            final text = await utf8.decoder
                .bind(socket)
                .join()
                .timeout(const Duration(seconds: 5));
            return text.split('\r\n\r\n').last;
          }(),
      ]);
    } finally {
      for (final socket in sockets) {
        socket.destroy();
      }
    }
  }

  test('both workers answer on one port, also after a rolling '
      'restart', () async {
    final (supervisor, port) = await start();
    Future<Set<String>> workers() async =>
        (await get(port, '/worker', count: 20)).toSet();
    const both = {'daravel-worker-0', 'daravel-worker-1'};
    expect(await workers(), both);
    final round = await supervisor.rollingRestart();
    expect(round.completed, isTrue, reason: round.summary);
    expect(await workers(), both);
    expect(
      log.records.map((record) => record.message),
      isNot(contains(contains('ended without closing'))),
    );
  });

  test('workers that are killed while they release what they hold have told of '
      'their connections', () async {
    final (supervisor, port) = await start(
      factory: _heldApp,
      shutdownTimeout: const Duration(seconds: 1),
    );
    final asked = get(
      port,
      '/held',
      count: 6,
    ).then<Object?>((_) => null, onError: (Object _) => null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await supervisor.stop();
    await asked;
    final line = log.records.singleWhere(
      (one) => one.context.containsKey('dropped_handling'),
    );
    expect(line.level, LogLevel.warning);
    expect(line.context, containsPair('missing_workers', isEmpty));
    expect(line.context, containsPair('timed_out', true));
    expect(line.context, containsPair('open', onCore ? 6 : 'unknown'));
    expect(
      line.context,
      containsPair('dropped_handling', onCore ? 6 : 'unknown'),
    );
  });

  test(
    'a worker lost: relic_native would go on handing it connections, so '
    'the server stops with exit code 1',
    skip: onCore ? 'relic only' : null,
    () async {
      final (supervisor, port) = await start();
      unawaited(get(port, '/die').then((_) {}, onError: (Object _) {}));
      await supervisor.done.timeout(const Duration(seconds: 20));
      expect(supervisor.exitCode, 1);
      expect(
        log.records.map((record) => record.message),
        contains(contains('ended without closing the native engine')),
      );
    },
  );

  final coreOnly = onCore ? null : 'core only: its part of the port ends too';

  test(
    'a worker lost on the core is replaced: the other serves on, and no '
    'new connection goes to the lost one',
    skip: coreOnly,
    () async {
      final (supervisor, port) = await start();
      // A connection of the worker that stays, open all along.
      final (kept, keptOf) = await _keepAlive(port);
      addTearDown(kept.close);
      final lost = keptOf == 'daravel-worker-0'
          ? 'daravel-worker-1'
          : 'daravel-worker-0';
      await _endWorker(port, lost);
      bool said(String text) =>
          log.records.any((record) => record.message.contains(text));
      await _until(() => said('exited unexpectedly'));
      // While nobody has replaced it, every new connection is answered by the
      // other one.
      expect(supervisor.stopping, isFalse);
      final alone = <String>{};
      for (var i = 0; i < 5; i++) {
        alone.addAll(await get(port, '/worker', count: 20));
      }
      expect(alone, contains(keptOf));
      await _until(() async {
        return (await get(port, '/worker', count: 20)).toSet().length == 2;
      });
      expect(await kept.ask('/worker'), keptOf);
      expect(supervisor.stopping, isFalse);
      expect(said('ended without closing'), isFalse);
    },
  );

  test(
    'workers lost on the core one after the other: a crash loop stops the '
    'server with exit code 1',
    skip: coreOnly,
    () async {
      final (supervisor, port) = await start(maxCrashesPerMinute: 2);
      await get(port, '/die').then((_) {}, onError: (Object _) {});
      await _until(
        () => log.records.any(
          (record) => record.message.contains('exited unexpectedly'),
        ),
      );
      expect(supervisor.stopping, isFalse);
      await get(port, '/die').then((_) {}, onError: (Object _) {});
      await supervisor.done.timeout(const Duration(seconds: 20));
      expect(supervisor.exitCode, 1);
      expect(
        log.records.map((record) => record.message),
        contains(startsWith('Crash loop: 2 worker exits')),
      );
    },
  );

  test(
    'a second server on the port of the first says so, once',
    skip: coreOnly ?? (Platform.isLinux ? null : 'known on Linux only'),
    () async {
      final port = await freePort();
      Future<(Process, StringBuffer)> serve() async {
        final server = await Process.start(
          Platform.resolvedExecutable,
          [p.join('test', 'fixtures', 'auto_server.dart'), '$port'],
          environment: {'DARAVEL_ENGINE': 'native', 'APP_ISOLATES': '2'},
        );
        addTearDown(() => server.kill(ProcessSignal.sigkill));
        final output = StringBuffer();
        addTearDown(() => printOnFailure('$output'));
        for (final stream in [server.stdout, server.stderr]) {
          stream.transform(utf8.decoder).listen(output.write);
        }
        // It is compiled first, half a minute on a busy machine.
        await _until(
          () => '$output'.contains('2 workers listening'),
          within: const Duration(minutes: 1),
        );
        return (server, output);
      }

      int warnings(StringBuffer output) =>
          'another process of this user serves'.allMatches('$output').length;
      final (first, firstOutput) = await serve();
      expect(warnings(firstOutput), 0);
      final (second, secondOutput) = await serve();
      expect(warnings(secondOutput), 1, reason: 'of two isolates');
      expect('$secondOutput', contains('[WARNING] Port $port: another'));
      // It serves all the same, and alone once the first has gone.
      first.kill();
      expect(await first.exitCode, 0);
      expect(
        await get(port, '/worker', count: 20),
        everyElement(endsWith('native 2')),
      );
      second.kill();
      expect(await second.exitCode, 0);
      expect(warnings(firstOutput), 0);
      expect(warnings(secondOutput), 1);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test('nobody names a library: the start says once which one serves, not '
      'for each isolate', () async {
    final server = await Process.start(
      Platform.resolvedExecutable,
      [p.join('test', 'fixtures', 'auto_server.dart'), '${await freePort()}'],
      environment: {
        'DARAVEL_ENGINE': 'native',
        'APP_ISOLATES': '2',
        'HTTP_NATIVE_BACKEND': '',
      },
    );
    addTearDown(() => server.kill(ProcessSignal.sigkill));
    final output = StringBuffer();
    addTearDown(() => printOnFailure('$output'));
    for (final stream in [server.stdout, server.stderr]) {
      stream.transform(utf8.decoder).listen(output.write);
    }
    // That line is the main isolate's and the others are its workers', which
    // write them on their own: nothing orders them.
    int told(String text) => text.allMatches('$output').length;
    await _until(
      () =>
          told('2 workers listening') > 0 &&
          told('(native engine, experimental)') > 1 &&
          told('HTTP_NATIVE_BACKEND is not set') > 0,
      within: const Duration(minutes: 1),
    );
    expect(told('(native engine, experimental)'), 2);
    expect(told('HTTP_NATIVE_BACKEND is not set'), 1);
    server.kill();
    await server.exitCode;
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final (store, held) in [('process', false), ('memory', true)]) {
    test(
      held
          ? 'APP_ISOLATES=auto with a store of one isolate: one serves'
          : 'APP_ISOLATES=auto: every isolate it came to answers',
      () async {
        final port = await freePort();
        final server = await Process.start(
          Platform.resolvedExecutable,
          [p.join('test', 'fixtures', 'auto_server.dart'), '$port'],
          environment: {
            'DARAVEL_ENGINE': 'native',
            'APP_ISOLATES': 'auto',
            'CACHE_STORE': store,
          },
        );
        final output = StringBuffer();
        addTearDown(() => printOnFailure('$output'));
        for (final stream in [server.stdout, server.stderr]) {
          stream.transform(utf8.decoder).listen(output.write);
        }
        int? code;
        final exited = server.exitCode.then((value) => code = value);
        addTearDown(() async {
          if (code == null) {
            server.kill(ProcessSignal.sigkill);
            await exited;
          }
        });
        final waited = Stopwatch()..start();
        while (!'$output'.contains('listening on')) {
          if (code != null || waited.elapsed > const Duration(minutes: 1)) {
            fail('it did not start, exit code $code:\n$output');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final first = (await get(port, '/worker')).single.split(' ');
        expect(first[1], 'native');
        final isolates = int.parse(first[2]);
        expect(isolates, held ? 1 : sizing.expected().isolates);
        // Connections enough for each: a new one goes to the isolate that
        // has the fewest.
        final answers = (await get(
          port,
          '/worker',
          count: isolates * 4,
        )).toSet();
        expect(answers, {
          if (isolates == 1)
            'main native 1'
          else
            for (var i = 0; i < isolates; i++)
              'daravel-worker-$i native $isolates',
        });
        server.kill();
        final ended = await exited.timeout(const Duration(seconds: 20));
        if (!Platform.isWindows) {
          expect(ended, 0, reason: '$output');
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}

/// Ends worker [name]: `/die/<name>` ends the isolate that has it, and any
/// other answers.
Future<void> _endWorker(int port, String name) async {
  for (var i = 0; i < 200; i++) {
    final client = HttpClient();
    try {
      final request = await client.get('127.0.0.1', port, '/die/$name');
      final response = await request.close();
      await response.drain<void>();
    } on OSError {
      // No IOException: macOS says so of a connection that was reset.
      return;
    } on IOException {
      return; // The connection ended with the isolate.
    } finally {
      client.close(force: true);
    }
  }
  fail('$name was not to be had');
}

/// A connection that stays open over several requests, and the worker that
/// has it.
Future<(_Kept, String)> _keepAlive(int port) async {
  final kept = _Kept(HttpClient()..maxConnectionsPerHost = 1, port);
  return (kept, await kept.ask('/worker'));
}

final class _Kept {
  _Kept(this._client, this._port);

  final HttpClient _client;
  final int _port;
  int? _local;

  /// The answer to [path], on the one connection there has been.
  Future<String> ask(String path) async {
    final request = await _client.get('127.0.0.1', _port, path);
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    final local = response.connectionInfo!.localPort;
    expect(_local ??= local, local, reason: 'the connection was cut');
    return text;
  }

  void close() => _client.close(force: true);
}

/// Waits until [done], twenty seconds at most.
Future<void> _until(
  FutureOr<bool> Function() done, {
  Duration within = const Duration(seconds: 20),
}) async {
  final watch = Stopwatch()..start();
  while (!await done()) {
    if (watch.elapsed > within) {
      fail('not within ${within.inSeconds} seconds');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
