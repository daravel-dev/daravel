import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  Future<Application> booted(Map<String, String> env) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  test(
    'the memory store with several HTTP isolates: each keeps its own',
    () async {
      final app = await booted(const {'CACHE_STORE': 'memory'});
      final advice = app.isolateLocalStateAdvice(4);
      expect(
        advice,
        'With 4 HTTP isolates, each keeps its own state in CACHE_STORE=memory: '
        'a value cached in one is not seen by another, and two of them can '
        'hold the same Cache.lock(). Use the process store '
        '(CACHE_STORE=process) on one machine, or database or redis for '
        'several.',
      );
    },
  );

  test('one HTTP isolate: nothing to say', () async {
    final app = await booted(const {'CACHE_STORE': 'memory'});
    expect(app.isolateLocalStateAdvice(1), isNull);
    expect(app.isolateLocalStateAdvice(0), isNull);
  });

  test('array is the memory store', () async {
    final app = await booted(const {'CACHE_STORE': 'array'});
    expect(app.isolateLocalStateAdvice(2), contains('CACHE_STORE=memory'));
  });

  test('the process store, and the default limiter, are shared', () async {
    final app = await booted(const {'CACHE_STORE': 'process'});
    expect(app.isolateLocalStateAdvice(4), isNull);
  });

  test('a limiter and unique locks in memory are named too', () async {
    final app = await booted(const {
      'CACHE_STORE': 'database',
      'CACHE_LIMITER': 'memory',
      'QUEUE_UNIQUE_LOCK_STORE': 'array',
    });
    expect(
      app.isolateLocalStateAdvice(3),
      startsWith(
        'With 3 HTTP isolates, each keeps its own state in '
        'CACHE_LIMITER=memory, QUEUE_UNIQUE_LOCK_STORE=array: ',
      ),
    );
  });
}
