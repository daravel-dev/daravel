import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/concurrency/compute_pool.dart';

/// Isolates with one timer each, beside a job that cancels its own, for
/// late_timer_test.dart: prints after how many milliseconds the timer of 2 s
/// fired. In this order the event handler of Dart 3.14 puts it behind the
/// one of 7 s when the job's is removed. The job runs in a [ComputePool], or
/// with the argument `embedded <directory>` in an embedded worker.
void _one((int, SendPort) a) {
  final (ms, main) = a;
  final watch = Stopwatch()..start();
  Timer(
    Duration(milliseconds: ms),
    () => main.send((ms, watch.elapsedMilliseconds)),
  );
  main.send(null);
}

Future<void> Function() _job(SendPort main) => () async {
  final go = ReceivePort();
  final timer = Timer(const Duration(seconds: 30), () {});
  main.send(go.sendPort);
  await go.first;
  timer.cancel();
};

/// Top-level: its worker says what it has done in files of its directory.
Application embeddedApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        })
        .withLogLevel(LogLevel.error)
        .withEmbeddedWorker('job', (app, control) async {
          Timer? timer;
          await for (final path in control.messages) {
            if (path is! String || path == 'stop') {
              break;
            }
            timer == null
                ? timer = Timer(const Duration(seconds: 30), () {})
                : timer.cancel();
            File(path).writeAsStringSync('');
          }
          return 0;
        })
        .create();

/// Without a timer here: until the event handler has the last one.
void _settle() {
  final watch = Stopwatch()..start();
  while (watch.elapsedMilliseconds < 20) {}
}

Future<void> main(List<String> args) async {
  final inbox = ReceivePort();
  final messages = StreamIterator<Object?>(inbox);
  // On a busy machine a timer can fire while the isolates still start.
  int? after;
  Future<Object?> next() async {
    while (await messages.moveNext()) {
      if (messages.current case (final int ms, final int fired)) {
        after = ms == 2000 ? fired : after;
        continue;
      }
      _settle();
      return messages.current;
    }
    throw StateError('closed');
  }

  Future<void> start(int ms) async {
    await Isolate.spawn(_one, (ms, inbox.sendPort));
    await next();
  }

  EmbeddedWorkers? embedded;
  Future<void> tell(String name) async {
    final file = File('${args.last}${Platform.pathSeparator}$name');
    await embedded!.send('job', file.path);
    while (!file.existsSync()) {
      await Future<void>(() => sleep(const Duration(milliseconds: 5)));
    }
    _settle();
  }

  if (args.isNotEmpty) {
    embedded = EmbeddedWorkers(
      embeddedApp,
      roles: const [],
      custom: const ['job'],
      logger: Logger(handlers: const []),
    );
    await embedded.start();
  }
  await start(1000);
  await start(7000);
  await start(1500);
  final Future<void> Function() cancel;
  if (embedded != null) {
    await tell('set');
    cancel = () => tell('cancelled');
  } else {
    final job = ComputePool(() => 1).run(_job(inbox.sendPort));
    final go = await next() as SendPort;
    cancel = () {
      go.send(null);
      return job;
    };
  }
  await start(31000);
  await start(2000);
  await cancel();
  await start(40000);
  await start(41000);
  while (after == null && await messages.moveNext()) {
    if (messages.current case (2000, final int fired)) {
      after = fired;
    }
  }
  print(after);
  exit(0);
}
