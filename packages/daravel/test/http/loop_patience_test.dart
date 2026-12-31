/// Who is refused when their turn on the event loop comes: a burst is served
/// whole, and in a storm nobody waits for longer than the limit.
library;

import 'package:daravel/src/http/loop_patience.dart';
import 'package:test/test.dart';

void main() {
  const limit = 100;
  late LoopPatience patience;
  setUp(() => patience = LoopPatience(limit));

  /// Whether one that came at [came] is refused when its turn is at [now].
  bool refuses({required int came, required int now}) =>
      patience.refuses(now - came, now);

  test('a burst that is over within three times the limit is served '
      'whole', () {
    for (var now = 1000; now <= 1300; now += 10) {
      expect(refuses(came: 1000, now: now), isFalse, reason: 'at $now');
    }
    expect(refuses(came: 1000, now: 1301), isTrue);
  });

  test('once a line has stood for longer, nobody in it is served who has '
      'waited for longer than the limit', () {
    // Twice as many come as have their turn.
    for (var now = 10; now <= 300; now += 10) {
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
    }
    expect(refuses(came: 201, now: 302), isTrue);
    expect(refuses(came: 202, now: 302), isFalse);
    // However long it goes on.
    for (var now = 310; now < 5000; now += 10) {
      expect(refuses(came: now - 101, now: now), isTrue);
      expect(refuses(came: now - 100, now: now), isFalse);
    }
  });

  test('a line is over once somebody comes after the last of it had their '
      'turn', () {
    for (var now = 0; now <= 400; now += 10) {
      refuses(came: 0, now: now);
    }
    // One came before that: it is the same line.
    expect(refuses(came: 399, now: 500), isTrue);
    expect(refuses(came: 500, now: 800), isFalse);
    expect(refuses(came: 501, now: 801), isTrue);
  });

  test('who is asked about before their turn does not end the line', () {
    // Twice as many come as have their turn; each is asked about as it comes.
    for (var now = 10; now <= 300; now += 10) {
      expect(patience.refuses(0, now, isTurn: false), isFalse);
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
      expect(patience.refuses(0, now, isTurn: false), isFalse);
    }
    expect(refuses(came: 201, now: 302), isTrue);
    expect(refuses(came: 202, now: 302), isFalse);
  });

  test('who is refused before their turn has had it with that', () {
    // Nobody had a turn for 400.
    expect(patience.refuses(400, 1000, isTurn: false), isTrue);
    expect(patience.refuses(101, 1001, isTurn: false), isTrue);
    expect(patience.refuses(100, 1001, isTurn: false), isFalse);
    expect(refuses(came: 899, now: 1002), isTrue);
    expect(refuses(came: 1002, now: 1002), isFalse);
    expect(refuses(came: 1003, now: 1302), isFalse);
  });

  test('those that do not wait are never refused', () {
    for (var now = 0; now < 1000; now++) {
      expect(refuses(came: now, now: now), isFalse);
    }
    expect(refuses(came: 999, now: 1299), isFalse);
  });
}
