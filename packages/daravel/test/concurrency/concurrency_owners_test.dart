import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Busy for [ms] milliseconds in a worker, then answers 42.
int spin(int ms) {
  final stopwatch = Stopwatch()..start();
  while (stopwatch.elapsedMilliseconds < ms) {}
  return 42;
}

int spinLong() => spin(600);

/// The compute workers are shared by every application of an isolate; one
/// that shuts down while another still uses them (two scheduled commands
/// at once, each with an application of its own) must leave them running
/// (#530).
void main() {
  Future<Application> booted() async {
    final app = Application.configure(
      basePath: Directory.systemTemp.createTempSync('daravel_owners_').path,
    ).withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'}).create();
    await app.boot();
    return app;
  }

  test('an application that shuts down leaves the workers of another one '
      'running', () async {
    final a = await booted();
    final b = await booted();
    final work = a.run(() => Concurrency.run<int>([spinLong]));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await b.shutdown();
    expect(await work, [42]);
    await a.shutdown();
  });

  test('an application that never booted does not stop them either', () async {
    final a = await booted();
    final idle = Application.configure(
      basePath: Directory.systemTemp.createTempSync('daravel_owners_').path,
    ).withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'}).create();
    final work = a.run(() => Concurrency.run<int>([spinLong]));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await idle.shutdown();
    expect(await work, [42]);
    await a.shutdown();
  });

  test('the last application to shut down stops them', () async {
    final a = await booted();
    final b = await booted();
    final failed = a
        .run(() => Concurrency.run<int>([spinLong]))
        .then((_) => false, onError: (Object _) => true);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await b.shutdown();
    await a.shutdown();
    expect(await failed, isTrue, reason: 'its task ran on a stopped worker');
  });
}
