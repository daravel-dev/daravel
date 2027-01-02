import 'package:daravel/database_driver.dart';
import 'package:test/test.dart';

void main() {
  test('keeps what is used, and drops what is not', () {
    final cache = StatementCache<int>(size: 3);
    for (var i = 0; i < 20; i++) {
      cache['q$i'] = i;
      cache['often'] ??= -1;
      expect(cache['q$i'], i);
      expect(cache['often'], -1);
    }
    expect([
      for (var i = 0; i < 20; i++) ?cache['q$i'],
    ], hasLength(lessThan(6)));
    expect(cache['q0'], isNull);
  });

  test('takes a new value for a statement', () {
    final cache = StatementCache<int>(size: 1);
    cache['a'] = 1;
    cache['a'] = 2;
    expect(cache['a'], 2);
    cache['b'] = 3;
    expect(cache['a'], 2);
    cache['a'] = 4;
    expect(cache['a'], 4);
  });

  test('does not keep a very long statement', () {
    final cache = StatementCache<int>();
    final long = 'x' * (StatementCache.longestSql + 1);
    cache[long] = 1;
    expect(cache[long], isNull);
  });

  test('gives each entry it lets go of back, once', () {
    final left = <int>[];
    final cache = StatementCache<int>(size: 3, dropped: left.add);
    for (var i = 0; i < 20; i++) {
      cache['q$i'] = i;
      cache['often'] ??= -1;
      expect({...left, ...cache.values}, {-1, for (var j = 0; j <= i; j++) j});
      expect(left.length + cache.values.length, i + 2);
    }
    expect(left, isNot(contains(-1)));
    cache['often'] = -1;
    expect(left, isNot(contains(-1)), reason: 'the same value stays');
    cache['often'] = -2;
    expect(left.last, -1);
    cache.remove('often');
    expect(left.last, -2);
    cache.remove('often');
    cache.clear();
    expect(cache.values, isEmpty);
    expect(left..sort(), [-2, -1, for (var i = 0; i < 20; i++) i]);
  });
}
