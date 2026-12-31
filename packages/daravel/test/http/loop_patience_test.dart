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
  bool refuses({required int came, required int now}) {
    final isRefused = patience.refuses(now - came, now);
    patience.hadTurn(now - came, now);
    return isRefused;
  }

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

  test('a line in which nobody waits for long is no storm, however long it '
      'goes on', () {
    // Each came before the last one had its turn, as on a busy worker.
    for (var now = 1000; now < 100000; now += 2) {
      expect(refuses(came: now - 9, now: now), isFalse);
    }
    // Then something holds up the loop, once.
    for (var now = 100190; now < 100290; now += 10) {
      expect(refuses(came: 99990, now: now), isFalse, reason: 'at $now');
    }
    expect(refuses(came: 99990, now: 100290), isTrue);
  });

  test('one that has waited for longer than a burst may take is refused, if '
      'nobody had a turn meanwhile', () {
    expect(refuses(came: 1000, now: 1301), isTrue);
    expect(refuses(came: 1200, now: 1301), isTrue);
    expect(refuses(came: 1201, now: 1301), isFalse);
  });

  test('a question before the turn changes nothing', () {
    void ask(int now) {
      for (final waited in [0, 50, 101, 400]) {
        patience.refuses(waited, now);
      }
    }

    // Twice as many come as have their turn; each is asked about as it comes.
    for (var now = 10; now <= 300; now += 10) {
      ask(now);
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
      ask(now);
    }
    expect(patience.refuses(101, 302), isTrue);
    expect(refuses(came: 201, now: 302), isTrue);
    expect(refuses(came: 202, now: 302), isFalse);
  });

  test('those that do not wait are never refused', () {
    for (var now = 0; now < 1000; now++) {
      expect(refuses(came: now, now: now), isFalse);
    }
    expect(refuses(came: 999, now: 1299), isFalse);
  });
}
