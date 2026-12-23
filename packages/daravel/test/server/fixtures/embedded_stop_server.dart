import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// `Application.serveWith` with an embedded worker, for
/// embedded_stop_test.dart:
///
///     embedded_stop_server <isolates>
///
/// It listens on a free port of 127.0.0.1. `GET /slow` answers once the
/// server is draining and the worker has said, through the process cache,
/// that it was asked to stop; the worker `slow`, asked to stop, says so,
/// waits until the request is done and three seconds more, then writes to
/// the process cache through the coordinator and reads it back.
/// `GET /drain` marks the application draining (readiness only). Each prints a line when it starts
/// and when it is done, the worker one when it is asked to stop, and the
/// process `served` once serveWith returned. `SHUTDOWN_TIMEOUT` is 8 s.
/// Its directory is the environment's `SERVED_DIRECTORY`.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  return Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': 'local',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'console',
        'SHUTDOWN_TIMEOUT': '8s',
      })
      .withRouting(
        apiPrefix: '',
        api: (router) {
          router.get('/slow', (_) async {
            stdout.writeln('request started');
            // Ends only after the stop began, whenever the test sends it,
            // and the worker heard of it.
            await App.make<DrainSignal>().future;
            final store = App.make<CacheManager>().store('process');
            await until(
              () async => await store.get<String>('stopping') != null,
            );
            stdout.writeln('request done');
            await store.put('request', 'done');
            return 'ok';
          });
          router.get('/drain', (_) {
            App.make<Application>().markDraining();
            stdout.writeln('marked draining');
            return 'ok';
          });
        },
      )
      // Each application prints it once, when it shuts down.
      .withShutdown((_) async {
        stdout.writeln('closed ${Isolate.current.debugName}');
      })
      .withCoordinatorService(HttpExits.new)
      .withEmbeddedWorker('slow', (app, control) async {
        stdout.writeln('worker started');
        await control.stopping;
        final store = app.container.make<CacheManager>().store('process');
        stdout.writeln('worker stopping');
        await store.put('stopping', 'yes');
        // Past the end of HTTP: the coordinator must still answer. Under a
        // supervisor, once both HTTP isolates have exited; alone, a while
        // after the request.
        await until(() async => await store.get<String>('request') != null);
        final isolates = int.parse(
          Platform.environment['SERVED_ISOLATES'] ?? '1',
        );
        if (isolates > 1) {
          final channel = app.container.make<CoordinatorChannel>();
          await until(
            () async =>
                await channel.call(HttpExits.serviceName, 'count', const {}) ==
                isolates,
          );
        } else {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
        await store.put('stop', 'kept');
        stdout.writeln('worker cache ${await store.get<String>('stop')}');
        stdout.writeln('worker done');
        return 0;
      })
      .create();
}

/// Polls [done] every 20 ms, for at most 30 seconds.
Future<void> until(Future<bool> Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!await done() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: 0,
    isolates: int.parse(arguments.first),
    embedWorkers: const ['slow'],
  );
  stdout.writeln('served');
}

/// Counts the HTTP worker isolates the supervisor saw exit.
final class HttpExits implements CoordinatorService, WorkerAwareService {
  static const String serviceName = 'http_exits';
  final Set<String> _gone = {};

  @override
  String get name => serviceName;

  @override
  void forgetWorker(String worker) {
    if (worker.startsWith('daravel-worker-')) {
      _gone.add(worker);
    }
  }

  @override
  Object? handle(String op, Map<String, Object?> args) => _gone.length;

  @override
  Map<String, Object?> stats() => {'gone': _gone.length};
}
