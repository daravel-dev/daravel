import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Joins a presence channel for its worker as soon as it boots, as a worker
/// does for its connections.
final class _Joins extends ServiceProvider {
  const _Joins({this.hangs = false, this.stands = Duration.zero});

  /// Whether the boot never ends.
  final bool hangs;

  /// How long the isolate then stands in a call that nothing interrupts,
  /// once it was told to drain.
  final Duration stands;

  @override
  Future<void> boot(Container container) async {
    final worker = Isolate.current.debugName!;
    if (!worker.startsWith('daravel-worker')) {
      return;
    }
    final joining = Timer.periodic(const Duration(milliseconds: 1), (_) {
      _join(container, worker).ignore();
    });
    await _join(container, worker);
    if (hangs) {
      await Completer<void>().future;
    }
    joining.cancel();
  }

  static Future<Object?> _join(Container container, String worker) =>
      container.make<CoordinatorChannel>().call('channels', 'join', {
        'channel': 'presence-room',
        'socket': worker,
        'user_id': worker,
        'worker': worker,
      });
}

Application _app(_Joins joins) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([joins])
        .withShutdown((_) async {
          if (joins.stands > Duration.zero) {
            sleep(joins.stands);
          }
        })
        .create();

Application neverReadyApp() => _app(const _Joins(hangs: true));

Application standsStillApp() =>
    _app(const _Joins(stands: Duration(milliseconds: 3500)));

/// What a worker registered at a coordinator that outlives the supervisor
/// (`ownsCoordinator: false`, or a respawn that failed) goes with it, on
/// every way it can end.
void main() {
  late Coordinator coordinator;
  setUp(() => coordinator = createStandardCoordinator());
  tearDown(() => coordinator.close());

  Future<Supervisor> supervisor(
    ApplicationFactory app, {
    Duration readyTimeout = const Duration(seconds: 30),
  }) async => Supervisor(
    app,
    ServeOptions(
      host: '127.0.0.1',
      port: await freePort(),
      isolates: 1,
      handleSignals: false,
      shutdownTimeout: Duration.zero,
      readyTimeout: readyTimeout,
    ),
    logger: Logger(minimumLevel: LogLevel.critical),
    coordinator: coordinator,
    ownsCoordinator: false,
  );

  Future<Object?> members() =>
      coordinator.handle('channels', 'users', {'channel': 'presence-room'});

  test('a worker killed because it did not get ready', () async {
    final starting = (await supervisor(
      neverReadyApp,
      readyTimeout: const Duration(seconds: 2),
    )).start();
    unawaited(starting.then<void>((_) {}, onError: (Object _) {}));
    final watch = Stopwatch()..start();
    while (((await members())! as List<Object?>).isEmpty) {
      expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await expectLater(starting, throwsA(isA<StateError>()));
    expect(await members(), isEmpty);
    // Nor by what it had sent before it ended.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await members(), isEmpty);
  });

  test('a worker killed at the stop: done waits until it has ended', () async {
    final server = await supervisor(standsStillApp);
    await server.start();
    expect(await members(), ['daravel-worker-0']);
    await server.stop();
    expect(await members(), isEmpty);
  });
}
