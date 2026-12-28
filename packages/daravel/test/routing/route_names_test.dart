import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('a URL costs the same whatever the number of routes', () {
    final router = Router();
    for (var i = 0; i < 20000; i++) {
      router.get('/r$i/{id}', (_) => null).name('r$i');
    }
    router.compile(MiddlewareRegistry());

    int time(String name) {
      final watch = Stopwatch()..start();
      for (var i = 0; i < 300; i++) {
        router.url(name, params: const {'id': 1});
      }
      return watch.elapsedMicroseconds;
    }

    time('r0'); // Warm.
    // The best of some rounds: another program may take one of them.
    int best(String name) =>
        [for (var i = 0; i < 7; i++) time(name)]
            .reduce((a, b) => a < b ? a : b);
    final first = best('r0'), last = best('r19999');
    expect(
      last,
      lessThan(first * 10),
      reason: 'first $first us, last $last us',
    );
  });

  test('a name is found before the compile and after a change of it', () {
    final router = Router();
    final route = router.get('/a', (_) => null).name('a');
    expect(router.url('a'), '/a');
    router.compile(MiddlewareRegistry());
    expect(router.url('a'), '/a');
    expect(router.has('a'), isTrue);
    route.name('b');
    expect(router.url('b'), '/a');
    expect(router.has('a'), isFalse);
    expect(() => router.url('a'), throwsA(isA<ArgumentError>()));
  });
}
