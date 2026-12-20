// A worker whose drain fails in a rolling restart (its shutdown throws)
// reports WorkerFailed before it exits. That is the old isolate's failure,
// not its replacement's: the round goes on, and the replacement serves.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Set per isolate when its application is built: a new value after each
/// restart.
final String bootId = '${Random().nextInt(1 << 32)}';

ApplicationBuilder _base() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/boot', (_) => {'boot': bootId}),
        );

/// Its shutdown, and so its drain, fails.
Application failingDrainApp() => _base()
    .withShutdown((_) async => throw StateError('the drain failed'))
    .create();

/// Boots slowly, so a test can send the supervisor a message while the
/// worker is not ready yet.
final class _SlowBoot extends ServiceProvider {
  @override
  Future<void> boot(Container container) =>
      Future<void>.delayed(const Duration(seconds: 2));
}

Application slowApp() => _base().withProviders([_SlowBoot()]).create();

void main() {
  late int port;
  late MemoryHandler log;
  setUp(() async {
    port = await freePort();
    log = MemoryHandler();
  });

  Supervisor makeSupervisor(Application Function() factory) {
    final supervisor = Supervisor(
      factory,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 2),
        readyTimeout: const Duration(seconds: 30),
      ),
      logger: Logger(handlers: [log]),
    );
    addTearDown(supervisor.stop);
    addTearDown(
      () => printOnFailure(
        log.records.map((r) => '${r.level.name} ${r.message}').join('\n'),
      ),
    );
    return supervisor;
  }

  Future<String> boot() async {
    final client = HttpClient();
    try {
      final request = await client.get('127.0.0.1', port, '/boot');
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      return (jsonDecode(body) as Map<String, Object?>)['boot']! as String;
    } finally {
      client.close(force: true);
    }
  }

  test('a drain that fails is the old worker\'s failure, not its '
      'replacement\'s: the round restarts every worker', () async {
    final supervisor = makeSupervisor(failingDrainApp);
    await supervisor.start();
    final before = {await boot(), await boot()};

    final result = await supervisor.rollingRestart();

    expect(result.workers.map((w) => w.status), [
      WorkerRestartStatus.restarted,
      WorkerRestartStatus.restarted,
    ], reason: result.summary);
    expect(result.completed, isTrue);
    expect(before, isNot(contains(await boot())), reason: 'replaced');
    expect(
      log.records
          .where((r) => r.level == LogLevel.warning)
          .map((r) => r.message),
      // Its WorkerFailed and its exit come on two ports, in either order:
      // before the exit it is a failure after ready, after it (the
      // replacement spawned) one of an earlier isolate.
      anyElement(
        anyOf(
          'Worker 0 failed after it was ready: Bad state: the drain failed',
          allOf(
            startsWith('Worker 0 failed in an earlier isolate (spawn '),
            endsWith('): Bad state: the drain failed'),
          ),
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a failure reported by an earlier isolate of a worker does not fail '
      'the spawn waiting to be ready', () async {
    final supervisor = makeSupervisor(slowApp);
    final started = supervisor.start();
    // Worker 0 boots (its first spawn); a failure of a spawn before it
    // comes in late, across ports.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final earlier = supervisor.debugGeneration(0) - 1;
    supervisor.debugMessage(
      WorkerFailed(0, 'an earlier isolate', generation: earlier),
    );
    await started;
    expect(
      log.records.map((r) => r.message),
      contains(
        'Worker 0 failed in an earlier isolate (spawn $earlier): an earlier '
        'isolate',
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));
}
