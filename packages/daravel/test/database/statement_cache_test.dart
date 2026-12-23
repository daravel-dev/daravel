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
}
