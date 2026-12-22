import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/concurrency/compute_pool.dart';

/// Isolates with one timer each, beside a job of a [ComputePool] that
/// cancels its own, for late_timer_test.dart: prints after how many
/// milliseconds the timer of 2 s fired. In this order the event handler of
/// Dart 3.14 puts it behind the one of 7 s when the job's is removed.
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

Future<void> main() async {
  final inbox = ReceivePort();
  final messages = StreamIterator<Object?>(inbox);
  Future<Object?> next() async {
    await messages.moveNext();
    // Without a timer here: until the event handler has the last one.
    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 20) {}
    return messages.current;
  }

  Future<void> start(int ms) async {
    await Isolate.spawn(_one, (ms, inbox.sendPort));
    await next();
  }

  await start(1000);
  await start(7000);
  await start(1500);
  final pool = ComputePool(() => 1);
  final job = pool.run(_job(inbox.sendPort));
  final go = await next() as SendPort;
  await start(31000);
  await start(2000);
  go.send(null);
  await job;
  await start(40000);
  await start(41000);
  while (await messages.moveNext()) {
    if (messages.current case (2000, final int after)) {
      print(after);
      break;
    }
  }
  exit(0);
}
