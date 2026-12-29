import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

void main() {
  test('a time that is lent is the recent one until it is taken back', () {
    final before = ServeClock.read();
    ServeClock.lend(before - 1000);
    expect(ServeClock.recent(), before - 1000);
    // Who needs the time itself still gets it.
    expect(ServeClock.read(), greaterThanOrEqualTo(before));
    ServeClock.takeBack();
    expect(ServeClock.recent(), greaterThanOrEqualTo(before));
  });
}
