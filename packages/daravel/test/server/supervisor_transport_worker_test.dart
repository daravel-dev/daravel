// The transport interface is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Ends worker 1 a moment after it booted, once: its isolate exits without
/// closing its server, as an error that ends the isolate does.
final class _LosesWorker1 extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (Isolate.current.debugName == 'daravel-worker-1') {
      Timer(const Duration(milliseconds: 500), Isolate.exit);
    }
  }
}

/// Holds the drain of its worker after the server has closed, until the
/// worker is killed.
final class _HangsInShutdown extends ServiceProvider {
  @override
  Future<void> shutdown(Container container) async {
    while (true) {}
  }
}

Application _app(
  List<ServiceProvider> providers, {
  ServerTransport transport = const _SharedTransport(),
}) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withHttpEngine('shared', (_) => transport)
        .withProviders(providers)
        .create();

/// Top-level factories: sendable to worker isolates.
Application losingApp() => _app([_LosesWorker1()]);
Application steadyApp() => _app(const []);
Application hangingShutdownApp() => _app([_HangsInShutdown()]);
Application heldApp() =>
    _app(const [], transport: const _SharedTransport(held: true));
Application apartApp() =>
    _app([_LosesWorker1()], transport: const _SharedTransport(apart: true));

/// A transport whose isolates share a server that is not told of an
/// isolate's end. It listens on nothing: only the workers' lives matter.
final class _SharedTransport implements ServerTransport {
  const _SharedTransport({this.held = false, this.apart = false});

  /// Whether closing it fails.
  final bool held;

  /// Whether an isolate takes its part of the server with it.
  final bool apart;

  @override
  ServerTransportInfo get info => ServerTransportInfo(
    package: 'fake',
    version: '1.0.0',
    backend: 'none',
    backendVersion: '0',
    platform: 'test',
    closesWithIsolate: apart,
  );

  @override
  Future<String?> unavailableReason() async => null;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) async => _SharedListener(held: held);
}

final class _SharedListener implements ServerTransportListener {
  const _SharedListener({required this.held});

  final bool held;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() async {}

  @override
  Future<void> forceClose() async {
    if (held) {
      throw StateError('still held');
    }
  }
}

/// A worker lost on a [ServerTransport] (#762): its isolates share one
/// native server, which goes on handing the lost one new connections that
/// nobody answers, so the server stops for the process manager to start it
/// again. On `dart:io` the worker is replaced, as before, and on a transport
/// that closes with its isolate ([ServerTransportInfo.closesWithIsolate]).
void main() {
  Future<(Supervisor, MemoryHandler)> start(
    ApplicationFactory factory, {
    required String engine,
    bool Function()? collectAsOnWindows,
    Duration shutdownTimeout = const Duration(seconds: 10),
  }) async {
    final log = MemoryHandler();
    final supervisor = Supervisor(
      factory,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        isolates: 2,
        handleSignals: false,
        engine: engine,
        drainGrace: Duration.zero,
        shutdownTimeout: shutdownTimeout,
      ),
      logger: Logger(handlers: [log]),
    );
    if (collectAsOnWindows != null) {
      supervisor
        ..debugTreatAsWindows = true
        ..debugCollect = collectAsOnWindows;
    }
    addTearDown(supervisor.stop);
    await supervisor.start();
    return (supervisor, log);
  }

  Iterable<String> messages(MemoryHandler log) =>
      log.records.map((record) => record.message);

  /// Waits until worker 1 is about to be replaced.
  Future<void> replaced(MemoryHandler log) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!messages(log).any((text) => text.contains('respawning')) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(messages(log), contains(contains('Worker 1 exited unexpectedly')));
  }

  test('a worker lost on a transport stops the server with exit code 1, '
      'and says why', () async {
    final (supervisor, log) = await start(losingApp, engine: 'shared');
    await supervisor.done.timeout(const Duration(seconds: 20));
    expect(supervisor.exitCode, 1);
    expect(
      messages(log),
      contains(startsWith('Worker 1 ended without closing the shared engine')),
    );
    expect(messages(log), isNot(contains(contains('respawning'))));
  });

  test('on Windows no garbage is collected for a worker that closed its '
      'transport and was killed afterwards', () async {
    var collections = 0;
    final (supervisor, _) = await start(
      hangingShutdownApp,
      engine: 'shared',
      collectAsOnWindows: () => ++collections > 0,
      shutdownTimeout: const Duration(seconds: 1),
    );
    final round = await supervisor.rollingRestart();
    expect(round.summary, 'restarted 2 (2 killed)');
    expect(supervisor.stopping, isFalse);
    expect(collections, 0);
  });

  test('a worker whose transport failed to close counts as lost', () async {
    final (supervisor, log) = await start(heldApp, engine: 'shared');
    unawaited(supervisor.rollingRestart());
    await supervisor.done.timeout(const Duration(seconds: 20));
    expect(supervisor.exitCode, 1);
    expect(
      messages(log),
      contains(contains('ended without closing the shared engine')),
    );
  });

  test('on a transport that closes with its isolate it is replaced, on '
      'Windows without collecting garbage', () async {
    var collections = 0;
    final (supervisor, log) = await start(
      apartApp,
      engine: 'shared',
      collectAsOnWindows: () => ++collections > 0,
    );
    await replaced(log);
    expect(supervisor.stopping, isFalse);
    expect(messages(log), isNot(contains(contains('without closing'))));
    expect(collections, 0);
  });

  test('on dart:io it is replaced', () async {
    final (supervisor, log) = await start(losingApp, engine: 'io');
    await replaced(log);
    expect(supervisor.stopping, isFalse);
  });

  test('a rolling restart on a transport, whose workers close it, goes '
      'on, and so does a stop', () async {
    final (supervisor, log) = await start(steadyApp, engine: 'shared');
    final round = await supervisor.rollingRestart();
    expect(round.completed, isTrue, reason: round.summary);
    expect(supervisor.stopping, isFalse);
    await supervisor.stop();
    expect(supervisor.exitCode, 0);
    expect(messages(log), isNot(contains(contains('without closing'))));
  });
}
